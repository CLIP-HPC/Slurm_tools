--[[
Tests for ../job_submit.lua with a stubbed slurm table.
Run from the plugins directory: lua tests/job_submit_test.lua
--]]

slurm = {
	SUCCESS = 0,
	ERROR = -1,
	NO_VAL = 4294967294,
	NO_VAL16 = 65534,
	ESLURM_INVALID_PARTITION_NAME = 2000,
	ESLURM_INVALID_NODE_COUNT = 2006,
	ESLURM_PATHNAME_TOO_LONG = 2012,
	ESLURM_BAD_TASK_COUNT = 2025,
	ESLURM_INVALID_TASK_MEMORY = 2044,
	ESLURM_INVALID_GRES = 2072,
	ESLURM_USER_ID_MISSING = 2022,
}
local messages, log_lines = {}, {}
-- Format the log lines as slurmctld does, so that a bad format string fails the tests
function slurm.log_info (fmt, ...)
	table.insert(log_lines, string.format(fmt, ...))
end
function slurm.log_user (fmt, ...)
	table.insert(messages, string.format(fmt, ...))
end

dofile("job_submit.lua")

local part_list = {
	c = { name = "c", flag_default = 1 },
	m = { name = "m", flag_default = 0 },
	g = { name = "g", flag_default = 0 },
	grid = { name = "grid", flag_default = 0 },
}

-- A batch job as sbatch sends it, with fields overridden by opts
local function job (opts)
	local j = {
		script = "#!/bin/bash\nhostname\n",
		argc = 1,
		user_name = "tester",
		alloc_node = "cbe-login-1",
		shared = slurm.NO_VAL16,
		min_nodes = slurm.NO_VAL,
		num_tasks = slurm.NO_VAL,
		ntasks_per_node = slurm.NO_VAL16,
		sockets_per_node = slurm.NO_VAL16,
		min_cpus = 1,
		time_limit = 60,
	}
	for k, v in pairs(opts or {}) do
		j[k] = v
	end
	return j
end

local failures, count = 0, 0
local function check (name, j, want_rc, want)
	count = count + 1
	messages = {}
	local rc = slurm_job_submit(j, part_list, 1000)
	local ok = rc == want_rc
	for k, v in pairs(want or {}) do
		if j[k] ~= v then
			ok = false
		end
	end
	if not ok then
		failures = failures + 1
		print(string.format("FAIL %s: rc=%s qos=%s reservation=%s", name, tostring(rc),
			tostring(j.qos), tostring(j.reservation)))
		for i, m in ipairs(messages) do
			print("     " .. m)
		end
	else
		print("ok   " .. name)
	end
end

local OK, GRES, MEM = slurm.SUCCESS, slurm.ESLURM_INVALID_GRES, slurm.ESLURM_INVALID_TASK_MEMORY
local G = 1024

-- Partition m: 200 GB floor for batch jobs, 128 GB for interactive sessions
check("batch on m with 32G is rejected", job{ partition = "m", min_mem_per_node = 32 * G }, MEM)
check("batch on m with 250G is accepted", job{ partition = "m", min_mem_per_node = 250 * G }, OK,
	{ qos = "m_short" })
check("batch on m without --mem is rejected", job{ partition = "m" }, MEM)
check("batch on c,m with 32G is rejected", job{ partition = "c,m", min_mem_per_node = 32 * G }, MEM)
check("batch on m with 2G per CPU is accepted", job{ partition = "m", min_mem_per_cpu = 2 * G }, OK)
check("OOD RStudio on m with 128G is accepted",
	job{ partition = "m", alloc_node = "cbe-ood-1", min_mem_per_node = 128 * G }, OK,
	{ qos = "interactive" })
check("OOD RStudio on m with 64G is rejected",
	job{ partition = "m", alloc_node = "cbe-ood-1", min_mem_per_node = 64 * G }, MEM)
check("salloc on m with 128G is accepted",
	job{ partition = "m", script = "", min_mem_per_node = 128 * G }, OK, { qos = "interactive" })

check("salloc on m with 512M per CPU is rejected (floor of 819.2 MB per CPU is not an integer)",
	job{ partition = "m", script = "", min_mem_per_cpu = 512 }, MEM)

-- Job script arguments: at most 50 (COPS-311) and 1,024 characters in total
local function args (n, len)
	local argv = { [0] = "job.sh" }
	for i = 1, n do
		argv[i] = string.rep("a", (len or 2) - 1)
	end
	return { argc = n + 1, argv = argv }
end
local TOO_LONG = slurm.ESLURM_PATHNAME_TOO_LONG
check("50 script arguments are accepted", job(args(50)), OK)
check("51 script arguments are rejected", job(args(51)), TOO_LONG)
check("script arguments of 1,024 characters are accepted", job(args(1, 1024)), OK)
check("script arguments of 1,025 characters are rejected", job(args(1, 1025)), TOO_LONG)

-- Messages print memory sizes as integers, and rejected jobs log a BAD: line
local function output (name, j, lines, pattern)
	count = count + 1
	messages, log_lines = {}, {}
	slurm_job_submit(j, part_list, 1000)
	for i, line in ipairs(lines()) do
		if line:find(pattern) then
			print("ok   " .. name)
			return
		end
	end
	failures = failures + 1
	print(string.format("FAIL %s: no line matches %s", name, pattern))
end
local function user_messages () return messages end
local function log_messages () return log_lines end
output("batch on m with 32G prints the request as an integer",
	job{ partition = "m", min_mem_per_node = 32.0 * G }, user_messages, "requested 32768 MB$")
output("batch on m with 32G logs a BAD: line",
	job{ partition = "m", min_mem_per_node = 32 * G }, log_messages, "BAD: Memory per node 32768 MB is too small")
output("batch on m with 512M per CPU logs a BAD: line",
	job{ partition = "m", min_mem_per_cpu = 512 }, log_messages, "BAD: Memory per cpu 512 MB is too small")
output("log lines show the UID as an integer and the job name",
	job{ partition = "m", name = "myjob" }, log_messages, "user tester%(UID=1000%) job_name=myjob BAD:")
output("log lines of a job without a name do not reuse the previous job name",
	job{ partition = "m" }, log_messages, "user tester%(UID=1000%) job_name=nil BAD:")

-- --mem-per-gpu=0 is stored in mem_per_tres
check("--mem-per-gpu=0 is rejected",
	job{ partition = "g", tres_per_job = "gres/gpu:1", mem_per_tres = "gres/gpu:0" }, MEM)
check("--mem-per-gpu=16G is accepted",
	job{ partition = "g", tres_per_job = "gres/gpu:1", mem_per_tres = "gres/gpu:16384" }, OK)
check("--exclusive with --mem-per-gpu=0 is still rejected",
	job{ partition = "g", shared = 0, tres_per_job = "gres/gpu:1", mem_per_tres = "gres/gpu:0" }, MEM)

-- Partition c: suggest m only when the job requests at least the m memory floor
local SUGGESTS_M, NO_SUGGESTION = "suggests m", "no suggestion"
local function suggestion (name, j, want)
	count = count + 1
	messages = {}
	slurm_job_submit(j, part_list, 1000)
	local got = NO_SUGGESTION
	for i, m in ipairs(messages) do
		if m:find("'m' partition", 1, true) then
			got = SUGGESTS_M
		end
	end
	if got ~= want then
		failures = failures + 1
		print(string.format("FAIL %s: %s", name, got))
		return
	end
	print("ok   " .. name)
end
suggestion("batch on c with 1 CPU and 40G does not suggest m",
	job{ partition = "c", min_mem_per_node = 40 * G }, NO_SUGGESTION)
suggestion("batch on c with 1 CPU and 250G suggests m",
	job{ partition = "c", min_mem_per_node = 250 * G }, SUGGESTS_M)
suggestion("batch on c with 8 CPUs and 30G per CPU suggests m",
	job{ partition = "c", min_cpus = 8, min_mem_per_cpu = 30 * G }, SUGGESTS_M)
suggestion("batch on c with 20 CPUs and 240G does not suggest m",
	job{ partition = "c", min_cpus = 20, min_mem_per_node = 240 * G }, NO_SUGGESTION)
suggestion("salloc on c with 1 CPU and 150G suggests m",
	job{ partition = "c", script = "", min_mem_per_node = 150 * G }, SUGGESTS_M)

-- salloc and srun without a batch script default to the interactive QOS
check("salloc without --qos gets interactive", job{ partition = "c", script = "" }, OK,
	{ qos = "interactive", reservation = "interactive" })
check("salloc without -p gets interactive and keeps its time limit", job{ script = "" }, OK,
	{ qos = "interactive", reservation = "interactive", time_limit = 60 })
check("salloc without -p and without --time gets 240 minutes",
	job{ script = "", time_limit = slurm.NO_VAL }, OK, { time_limit = 240 })
check("salloc with --time=600 is capped at 240 minutes",
	job{ partition = "c", script = "", time_limit = 600 }, OK, { time_limit = 240 })
check("salloc with --qos=long keeps it", job{ partition = "c", script = "", qos = "long" }, OK,
	{ qos = "c_long", reservation = nil })
check("salloc on grid keeps the grid QOS", job{ partition = "grid", script = "" }, OK,
	{ qos = nil })
check("sbatch without --qos gets short", job{ partition = "c" }, OK, { qos = "c_short" })
check("sbatch het job: first component is a batch job",
	job{ partition = "c", het_job_offset = 0 }, OK, { qos = "c_short", reservation = nil })
check("sbatch het job: later component without script is a batch job",
	job{ partition = "c", script = "", het_job_offset = 1, time_limit = 600 }, OK,
	{ qos = "c_short", reservation = nil, time_limit = 600 })
check("salloc without het job offset is interactive",
	job{ partition = "c", script = "", het_job_offset = slurm.NO_VAL }, OK, { qos = "interactive" })
check("salloc on g with a GPU gets interactive_gpu",
	job{ partition = "g", script = "", tres_per_job = "gres/gpu:1" }, OK,
	{ qos = "interactive", reservation = "interactive_gpu" })

-- Partition g: 1 or more GPUs, also with --exclusive (Slurm then allocates all GPUs of the node)
check("g without GPUs is rejected", job{ partition = "g" }, GRES)
check("c,g without GPUs is rejected", job{ partition = "c,g" }, GRES)
check("--qos=g_short without -p and without GPUs is accepted on the default partition",
	job{ qos = "g_short" }, OK)
check("--gpus=0 is rejected", job{ partition = "g", tres_per_job = "gres/gpu:0" }, GRES)
check("--gres=gpu:0 is rejected", job{ partition = "g", tres_per_node = "gres/gpu:0" }, GRES)
check("--gres=shard:1 is rejected", job{ partition = "g", tres_per_node = "gres/shard:1" }, GRES)
check("--gpus=1 is accepted", job{ partition = "g", tres_per_job = "gres/gpu:1" }, OK,
	{ qos = "g_short" })
check("--gres=gpu is accepted", job{ partition = "g", tres_per_node = "gres/gpu" }, OK)
check("--gpus=nvidia_b200:2 is accepted", job{ partition = "g", tres_per_job = "gres/gpu:nvidia_b200:2" }, OK)
check("MIG slice is accepted", job{ partition = "g", tres_per_job = "gres/gpu:nvidia_b200_1g.23gb:1" }, OK)
check("--gpus-per-task without --ntasks is rejected",
	job{ partition = "g", tres_per_task = "gres/gpu:1" }, slurm.ESLURM_BAD_TASK_COUNT)
check("--gpus-per-task with --ntasks is accepted",
	job{ partition = "g", tres_per_task = "gres/gpu:1", num_tasks = 2 }, OK)
check("--gres=gpu:1 --cpus-per-task=2 without --ntasks is accepted",
	job{ partition = "g", tres_per_node = "gres/gpu:1", tres_per_task = "cpu=2" }, OK)
check("salloc with a MIG slice and --cpus-per-task=4 gets interactive_gpu",
	job{ partition = "g", script = "", tres_per_node = "gres/gpu:nvidia_b200_1g.23gb:1",
		tres_per_task = "cpu=4" }, OK, { qos = "interactive", reservation = "interactive_gpu" })
check("--gpus-per-task with --cpus-per-task without --ntasks is rejected",
	job{ partition = "g", tres_per_task = "cpu=2,gres/gpu:1" }, slurm.ESLURM_BAD_TASK_COUNT)
check("--exclusive --gpus=1 is accepted",
	job{ partition = "g", tres_per_job = "gres/gpu:1", shared = 0 }, OK, { min_mem_per_node = 0 })
check("--exclusive with a MIG slice is accepted",
	job{ partition = "g", tres_per_job = "gres/gpu:nvidia_b200_1g.23gb:1", shared = 0 }, OK)
check("--exclusive on g without GPUs is rejected", job{ partition = "g", shared = 0 }, GRES)
check("--exclusive=user --gpus=1 keeps its memory request",
	job{ partition = "g", tres_per_job = "gres/gpu:1", shared = 2, min_mem_per_node = 8 * G }, OK,
	{ min_mem_per_node = 8 * G })

-- --exclusive allocates all memory of the node
check("--exclusive on c without --mem gets all memory",
	job{ partition = "c", shared = 0 }, OK, { min_mem_per_node = 0 })
check("--exclusive on c with --mem=8G gets all memory",
	job{ partition = "c", shared = 0, min_mem_per_node = 8 * G }, OK, { min_mem_per_node = 0 })
local mpg = job{ partition = "g", shared = 0, tres_per_job = "gres/gpu:1", mem_per_tres = "gres/gpu:16384" }
check("--exclusive on g with --mem-per-gpu gets all memory", mpg, OK, { min_mem_per_node = 0 })
count = count + 1
if mpg.mem_per_tres ~= nil then
	failures = failures + 1
	print("FAIL --exclusive on g drops --mem-per-gpu: mem_per_tres=" .. mpg.mem_per_tres)
else
	print("ok   --exclusive on g drops --mem-per-gpu")
end
check("--exclusive on m without --mem is accepted",
	job{ partition = "m", shared = 0 }, OK, { min_mem_per_node = 0 })
check("--exclusive with --mem=0 is still rejected",
	job{ partition = "c", shared = 0, min_mem_per_node = 0 }, MEM)

-- scontrol update of a running job
local function modify (name, desc, ptr, want_rc)
	count = count + 1
	local rc = slurm_job_modify(desc, ptr, part_list, 1000)
	if rc ~= want_rc then
		failures = failures + 1
		print(string.format("FAIL %s: rc=%s", name, tostring(rc)))
	else
		print("ok   " .. name)
	end
end
local base = { min_nodes = slurm.NO_VAL, max_nodes = slurm.NO_VAL, num_tasks = slurm.NO_VAL }
local function with (t)
	local d = {}
	for k, v in pairs(base) do d[k] = v end
	for k, v in pairs(t) do d[k] = v end
	return d
end
modify("modify to gpu:0 on g is rejected", with{ tres_per_node = "gres/gpu:0" },
	{ partition = "g", num_tasks = slurm.NO_VAL }, GRES)
modify("modify to gpu:2 on g is accepted", with{ tres_per_node = "gres/gpu:2" },
	{ partition = "g", num_tasks = slurm.NO_VAL }, OK)
modify("modify without GRES change is accepted", with{ time_limit = 30 },
	{ partition = "g", num_tasks = slurm.NO_VAL }, OK)
modify("modify of only --cpus-per-task on g is accepted", with{ tres_per_task = "cpu=4" },
	{ partition = "g", num_tasks = slurm.NO_VAL }, OK)
modify("modify to shard:1 on g is rejected", with{ tres_per_node = "gres/shard:1" },
	{ partition = "g", num_tasks = slurm.NO_VAL }, GRES)
modify("modify to gres=none on g is rejected", with{ tres_per_node = "gres/none" },
	{ partition = "g", num_tasks = slurm.NO_VAL }, GRES)
modify("modify to empty TresPerNode on g is rejected", with{ tres_per_node = "" },
	{ partition = "g", num_tasks = slurm.NO_VAL }, GRES)
modify("modify to empty TresPerTask on g is rejected", with{ tres_per_task = "" },
	{ partition = "g", num_tasks = slurm.NO_VAL }, GRES)
modify("modify to only cpu per task with gres=none on g is rejected",
	with{ tres_per_node = "gres/none", tres_per_task = "cpu=4" },
	{ partition = "g", num_tasks = slurm.NO_VAL }, GRES)

print(string.format("%d tests, %d failures", count, failures))
os.exit(failures == 0 and 0 or 1)
