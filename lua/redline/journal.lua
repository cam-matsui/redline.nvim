local uv = vim.uv
local M = {}

function M.path(pr)
    local key = table.concat({ pr.host or 'github.com', pr.node_id or pr.url, pr.head_oid, pr.base_oid }, '\n')
    return vim.fs.joinpath(vim.fn.stdpath('state'), 'redline', 'pending', vim.fn.sha256(key) .. '.json')
end

function M.read(path)
    local stat, problem, code = uv.fs_lstat(path)
    if not stat then
        if code ~= 'ENOENT' then
            return nil, problem or 'Cannot inspect draft journal'
        end
        return nil
    end
    if stat.type ~= 'file' then
        return nil, 'Not a regular draft journal: ' .. path
    end
    local ok, lines = pcall(vim.fn.readfile, path)
    if not ok then
        return nil, 'Could not read draft journal'
    end
    local decoded, data = pcall(vim.json.decode, table.concat(lines, '\n'))
    if not decoded or type(data) ~= 'table' or data.version ~= 1 then
        return nil, 'Invalid draft journal: ' .. path
    end
    if data.revision ~= nil and type(data.revision) ~= 'number' then
        return nil, 'Invalid journal revision: ' .. path
    end
    return data
end

local function replace(path, data)
    local ok, serialized = pcall(vim.json.encode, data)
    if not ok then
        return nil, tostring(serialized)
    end
    local tmp = path .. '.' .. uv.os_getpid() .. '.' .. tostring(uv.hrtime()) .. '.tmp'
    local fd, err = uv.fs_open(tmp, 'wx', 384)
    if not fd then
        return nil, err
    end
    local bytes, write_err = uv.fs_write(fd, serialized, 0)
    if bytes == #serialized then
        local flushed, problem = uv.fs_fsync(fd)
        if not flushed then
            bytes, write_err = nil, problem
        end
    end
    uv.fs_close(fd)
    if bytes ~= #serialized then
        uv.fs_unlink(tmp)
        return nil, write_err or 'Short write'
    end
    local renamed, rename_err = uv.fs_rename(tmp, path)
    if not renamed then
        uv.fs_unlink(tmp)
        return nil, rename_err
    end
    return true
end

function M.current(path, revision)
    local old, read_err = M.read(path)
    if read_err then
        return nil, read_err
    end
    if (old and old.revision) ~= revision then
        return nil, 'Journal changed elsewhere; export your work and reopen in a fresh session: ' .. path
    end
    return true
end

-- Serialize the revision check and rename, never the network round trip. A
-- competing editor must re-open the review instead of replacing newer intent.
function M.write(path, data)
    local created, problem = pcall(vim.fn.mkdir, vim.fs.dirname(path), 'p', 448)
    if not created then
        return nil, problem
    end
    local lock = path .. '.lock'
    local fd, err = uv.fs_open(lock, 'wx', 384)
    if not fd then
        return nil, 'Cannot lock draft journal: ' .. tostring(err)
    end
    local before = data.revision
    local ok, written, why = pcall(function()
        local current, problem = M.current(path, before)
        if not current then
            return nil, problem
        end
        data.revision = (before or 0) + 1
        return replace(path, data)
    end)
    uv.fs_close(fd)
    uv.fs_unlink(lock)
    if not ok or not written then
        data.revision = before
        return nil, ok and why or written
    end
    return true
end

return M
