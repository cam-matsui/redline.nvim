-- Serialize real GitHub mutations across tabs, including thread actions that
-- don't participate in the per-review writer. Reads stay independently async.
local M = {}
local priorities = { submit = 1, sync = 2, thread = 3, open = 4, refresh = 5, metadata = 6 }
local pending, busy, next_at = {}, false, 0
local function pump()
    if busy or #pending == 0 then
        return
    end
    busy = true
    local delay = math.max(0, next_at - vim.uv.now())
    vim.defer_fn(function()
        local index = 1
        for i = 2, #pending do
            if pending[i].priority < pending[index].priority then
                index = i
            end
        end
        local job = table.remove(pending, index)
        local function done(backoff)
            next_at = vim.uv.now() + math.max(1000, backoff or 0)
            busy = false
            pump()
        end
        local ok, err = pcall(job.run, done, job.waited)
        if not ok then
            done()
            vim.notify('redline: ' .. tostring(err), vim.log.levels.ERROR)
        end
    end, delay)
end

function M.mutation(kind, run)
    pending[#pending + 1] =
        { priority = priorities[kind] or priorities.sync, run = run, waited = busy or next_at > vim.uv.now() }
    pump()
end

return M
