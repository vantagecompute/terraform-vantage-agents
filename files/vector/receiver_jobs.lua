-- On the monitoring machine, after receiver.vrl: Slurm names a job's partition
-- and account only on its job_start and job_end records. This keeps them per
-- job (cluster and sluid) and adds them to every output line and step event
-- of the job, so a query can filter output by partition or account.
--
-- Kept in memory only: after the receiver restarts, a running job's lines go
-- without them until its next job_start (a requeue). A job is forgotten ten
-- minutes after its job_end (other nodes' last lines come later), or after 30
-- days without a record; at most MAX_JOBS jobs are kept.

local MAX_JOBS = 200000
local AFTER_END = 600
local IDLE = 30 * 86400

function init()
  jobs = {}
  njobs = 0
end

function process(event, emit)
  local log = event.log
  local meta = log.meta
  if type(meta) == "table" and meta.sluid ~= nil then
    local key = tostring(log.cluster) .. "/" .. tostring(meta.sluid)
    local now = os.time()
    local job = jobs[key]
    if log.kind == "job_start" or log.kind == "job_end" then
      if job == nil and njobs < MAX_JOBS then
        job = {}
        jobs[key] = job
        njobs = njobs + 1
      end
      if job ~= nil then
        job.partition = meta.partition
        job.account = meta.account
        job.seen = now
        if log.kind == "job_end" then job.ended = now end
      end
    elseif job ~= nil then
      if meta.partition == nil then meta.partition = job.partition end
      if meta.account == nil then meta.account = job.account end
      job.seen = now
    end
  end
  log.kind = nil
  emit(event)
end

function forget()
  local now = os.time()
  for key, job in pairs(jobs) do
    if (job.ended ~= nil and now - job.ended > AFTER_END) or now - job.seen > IDLE then
      jobs[key] = nil
      njobs = njobs - 1
    end
  end
end
